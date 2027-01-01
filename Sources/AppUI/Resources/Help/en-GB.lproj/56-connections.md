# Connections

A connection is a server that you have saved, with the settings for it. Choose **Server › Connections…** (⇧⌘K) to open the Connections window. The list is on the left, and the settings of the selected connection are on the right.

## Add a connection

1. Choose the **+** button, then **SFTP** or **SCP**.
2. Type the name or address of the server in **Server**.
3. Fill in the other fields that you need.

A field is saved when you press Return or leave it. A new connection is saved once all its values are valid. If it has no name, it takes the name of the server. A value that is not valid is not saved, and a message below the field says why. **⌘Z** undoes your changes one at a time until you select another connection, but never a password or passphrase.

If you use a host alias from `~/.ssh/config`, type the alias in **Server** and leave **Use ~/.ssh/config for this host** on.

## Authentication

- **Password** logs in with the password of your account.
- **SSH Key** logs in with the private key file that you choose, and its passphrase if it has one.
- **Agent** uses the keys of your SSH agent.
- **Ask Each Time** asks you whenever you connect, and remembers nothing. Only SFTP has it.

## Passwords and passphrases

You can type a password or passphrase in the window once the connection is saved. It goes to the Keychain. It is never part of the saved connection or of an export. **Forget Password** and **Forget Passphrase** remove it again.

The window tells you if it could not be saved in the Keychain. The rest of the connection is still saved, and you are asked when you connect.

## Groups, order and search

Choose the **+** button, then **New Group…**, to add a group. Drag connections to put them in order or into a group, or choose the group under **Group**. Control-click the name of a group to rename it, move it up or down, or delete it. Its connections stay when you delete a group. The search field finds connections by name, server or user. The star marks a connection as a favourite.

## Test a connection

**Test Connection** connects, looks at the initial folder and disconnects again. It opens nothing in your panes. You can test only SFTP and SCP connections. It takes up to 30 seconds, and the time stops while a question waits for you. **Cancel** or any change to the connection ends it. **Test Connection** and **Connect** are dimmed while the server is missing or a value is not valid. Testing a new connection also saves it.

A test always asks for the password or passphrase, also when one is stored in the Keychain. Questions appear as sheets on the Connections window. See the topic Passwords and host keys.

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
- **Import from ~/.ssh/config…** is meant to add the hosts in your SSH configuration. CleanerFiles cannot read these hosts yet, and it says so. Type a host alias in **Server** instead.
