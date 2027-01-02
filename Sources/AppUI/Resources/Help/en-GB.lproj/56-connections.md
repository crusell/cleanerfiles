# Connections

A connection is a server that you have saved, with the settings for it. Choose **Server › Connections…** (⇧⌘K) to open the Connections window. The list is on the left, and the settings of the selected connection are on the right.

## Add a connection

1. Choose the **+** button, then the protocol: **SFTP**, **SCP**, **FTP**, one of the two kinds of **FTPS**, **S3**, **WebDAV** or **SMB**.
2. Type the name or address of the server in **Server**, or for S3 and WebDAV the address in **Endpoint** or **URL**.
3. Fill in the other fields that you need.

A field is saved when you press Return or leave it. A new connection is saved once all its values are valid. If it has no name, it takes the name of the server. A value that is not valid is not saved, and a message below the field says why. **⌘Z** undoes your changes one at a time until you select another connection, but never a password or passphrase.

For SFTP and SCP, if you use a host alias from `~/.ssh/config`, type the alias in **Server** and leave **Use ~/.ssh/config for this host** on. **Server** completes the aliases as you type.

## Authentication

SFTP and SCP connections have these choices.

- **Password** logs in with the password of your account.
- **SSH Key** logs in with the private key file that you choose, and its passphrase if it has one.
- **Agent** uses the keys of your SSH agent.
- **Ask Each Time** asks you whenever you connect, and remembers nothing. Only SFTP has it.

## A server without SFTP

Some servers offer SSH but not SFTP. With **Use SCP when SFTP is not available** on, an SFTP connection to such a server uses SCP instead. The first time, CleanerFiles has to log in twice to find this out, so it may ask for your password or one-time code twice. It then remembers the server until you quit CleanerFiles or change the connection, and logs in once. A pane on such a connection, or on one of type **SCP**, shows **Limited** in its path bar: folders are listed through the server’s shell, transfers can’t resume, and files are copied one at a time. Hold the pointer over **Limited** to read this. With the setting off, the connection does not open. To log in once from the start, change the connection's protocol to **SCP**.

## FTP and FTPS

- **FTP** is the old protocol without protection. Use it only if the server offers nothing else.
- **FTPS (Explicit TLS)** connects on port 21 and protects the connection with TLS before it logs in. If the server refuses, CleanerFiles does not connect. It never goes on without protection.
- **FTPS (Implicit TLS)** is protected from the first moment and normally uses port 990.

The server's administrator can tell you which one to use. An empty **Port** means 21, or 990 for implicit FTPS.

An FTP or FTPS connection logs in with **User** and **Password**. Turn on **Anonymous** for a server that lets anybody in: **User** and **Password** are then hidden, and come back with their values when you turn it off. Without Anonymous, you cannot connect or test until **User** is filled in.

These settings are under **Options**.

- **Mode**: with **Passive**, CleanerFiles opens the connections for files and folder lists. With **Active**, the server connects back to this Mac, which does not work through most home and office routers.
- **Encoding**: how the server writes file names. Keep **UTF-8** unless names with accented or other special letters look wrong.
- **Server time zone**: the time zone of the file times in folder lists that do not name one. Type an identifier such as `Europe/Stockholm`, or `UTC`.
- **List command**: how folders are listed on a server that has no more exact way. **Automatic** tries `LIST -a`, which includes hidden files, and uses `LIST` if the server refuses.
- **Keep-alive during transfers** sends a small command now and then while a file is transferred, so that the connection is not closed as idle. Turn it off if the server objects.

## S3

An S3 connection opens the buckets of an object store. Choose the **Provider** first: it fills in the endpoint, the region and the addressing that the provider needs.

- **Amazon S3**: the endpoint follows the **Region**, and you cannot change it.
- **Cloudflare R2**: replace `<account id>` in **Endpoint** with the ID of your Cloudflare account. The region is `auto`.
- **Backblaze B2** and **Wasabi**: the endpoint follows the region that you type.
- **Other S3-Compatible**: type the endpoint, such as `https://s3.example.com`, and the region that the server expects.

**Access Key ID** and **Secret Key** take the keys that the provider gave you. The secret key goes to the Keychain like a password. With **Bucket** empty, the top folder lists every bucket that the keys may list. With a bucket, only that one is shown.

- **Path-style addressing** puts the bucket in the path of each request rather than in the server name. Most servers other than Amazon need it.
- **Send ACL headers** sends the permissions of an uploaded object. Leave it off unless the store asks for it.
- **Ask for a session token**: with temporary keys, you are also asked for their session token when you connect. The token is kept only while the connection is open, and never saved.

If the server refuses the keys, the editor says that the access key ID or the secret key may be wrong, or that the keys may not open the bucket.

## WebDAV

A WebDAV connection opens the folder of its **URL**, such as `https://example.com/dav`. It logs in with **User** and **Password**. **Authentication** is **Automatic** unless the server needs **Basic** or **Digest**. **Server** says which kind of server it is; keep **Automatic** unless CleanerFiles guesses wrong.

## SMB

An SMB connection opens a share on a Windows PC, a NAS or another Mac. Fill in **Server**, and the **Share** and **User** if you know them. macOS connects to the server: it asks for the password in its own window and keeps it in your Keychain, and without a share it shows the shares of the server. CleanerFiles never sees the password, so the editor has no password field and no **Test Connection**.

While macOS connects, the pane shows Connecting; press Esc to stop. The share then appears in **Locations** in the sidebar, and the pane opens the **Initial Folder** in it, or the top of the share if that folder is not there. The status bar then says so. The share is a folder on this Mac like any other, so the path bar has no badge for it.

The connection shows Connected while its share is mounted, also when Finder mounted it. **Disconnect** ejects the share, as **Eject** does, and asks first if a transfer still uses it. Quitting CleanerFiles leaves the share mounted. A share that goes away is not connected again on its own.

## When a connection is not encrypted

With plain FTP, or an S3 endpoint or WebDAV URL that begins with `http://`, your files travel unencrypted, and anybody on the way between this Mac and the server can read them. With FTP and WebDAV this is so for your password too. S3 signs each request with the secret key and never sends the key itself, but the requests can be read and repeated. The editor shows a warning that you cannot close, and **Not encrypted** with an open lock beside **Protocol**. A pane on such a connection shows **Not encrypted** in its path bar. This is so for an anonymous login too.

Before CleanerFiles first uses your password or secret key, it also asks you. See the topic Passwords and host keys.

## Passwords and passphrases

You can type a password or passphrase in the window once the connection is saved. It goes to the Keychain. It is never part of the saved connection or of an export. **Forget Password** and **Forget Passphrase** remove it again.

The window tells you if it could not be saved in the Keychain. The rest of the connection is still saved, and you are asked when you connect.

## Groups, order and search

Choose the **+** button, then **New Group…**, to add a group. Drag connections to put them in order or into a group, or choose the group under **Group**. Control-click the name of a group to rename it, move it up or down, or delete it. Its connections stay when you delete a group. The search field finds connections by name, server or user. The star marks a connection as a favourite.

## Test a connection

**Test Connection** connects, looks at the initial folder and disconnects again. It opens nothing in your panes. You can test connections of every protocol but SMB. It takes up to 30 seconds, and the time stops while a question waits for you. **Cancel** or any change to the connection ends it. **Test Connection** and **Connect** are dimmed while the server is missing or a value is not valid, for FTP and FTPS while there is no user and Anonymous is off, for WebDAV while there is no URL or user, and for S3 while there is no access key ID, region or endpoint. Testing a new connection also saves it.

A test always asks for the password or passphrase, also when one is stored in the Keychain. A test of an unencrypted connection that is not anonymous also shows the warning about encryption every time. Questions appear as sheets on the Connections window. See the topic Passwords and host keys.

## Connect

Choose **Connect**, or double-click the connection or press Return in the list. The server opens in the active pane of the front main window, at its **Initial Folder**, or at the top folder of the server if that field is empty. If the connection has a **Local Folder**, the other pane shows that folder. If the folder is missing, the other pane stays as it is.

## Duplicate and delete

**Duplicate** makes a copy of a connection, without its password. To delete connections, select them, then choose **Delete** in the **More** menu below the list, or press the Delete key. CleanerFiles asks first, and you cannot undo this. The saved password is deleted too, but the saved host key stays.

## The saved host key

**Host Key** shows the key that CleanerFiles saved for the server's address. **Show…** shows the whole fingerprint. **Forget** removes the key after asking you, so that you are asked about the server again when you next connect.

## Export and import

The **More** menu below the list has these commands.

- **Export…** saves the selected connections, or all of them if none is selected, in a `.cfmconnections` file. The file has no passwords or passphrases.
- **Import…** reads such a file. You choose which connections to add. The list also shows the records that were skipped, and why. A connection whose name is already used gets a number.
- **Import from ~/.ssh/config…** adds the hosts that your SSH configuration names. You choose which ones. It says so if there are none.
