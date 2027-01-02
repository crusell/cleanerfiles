# Passwords, host keys and certificates

When CleanerFiles logs in to a server, it may ask you for a secret, or ask whether to trust the server because of its host key or certificate. The question appears as a sheet on the window that started the connection.

## Before a password goes unencrypted

Plain FTP, and WebDAV with a URL that begins with `http://`, send your password as it is. S3 with an `http://` endpoint sends no secret key, but your files and requests travel unencrypted. Before the first time, before CleanerFiles reads the password or secret key from the Keychain or asks you to type it, a sheet names the connection and the address and says so.

- **Cancel** does not connect. **Return** and **Esc** choose it.
- **Connect Anyway** goes on with the login.

For a saved connection, your answer is remembered for this server on this Mac only, and it is not exported. If you change the protocol, host or port of the connection, or the URL or endpoint, you are asked again. A connection that is not saved asks every time you connect. An anonymous login has no password, so it is not asked about. You can turn this warning off in **CleanerFiles › Settings…**.

## Passwords and key passphrases

Type the password of your account, or the passphrase that protects your key file, and choose **Connect**. **Cancel** ends the attempt. If the server does not accept what you typed, you are asked again.

The server may also ask a question of its own, for example for a one-time code. The sheet shows the server's words in quotation marks. Type the answer and choose **Continue**. A code is never kept: you type it each time.

## S3 keys

An S3 connection asks for its **Secret Key**. The sheet shows the **Access Key ID** that it belongs to. With **Ask for a session token** on, it also asks for the **Session Token** of temporary keys. The secret key can be remembered in the Keychain, the session token never: it is asked for each time you connect. When temporary keys expire while you work, the connection ends, and the next connect asks for new keys.

## WebDAV servers that ask later

Some WebDAV servers let everybody read, and ask for a password only when you change something. CleanerFiles then asks once, when you first make a change, unless the Keychain has the password. The question waits for **Review**, and it offers no **Remember in Keychain**, because a password is remembered only when it has led to a connection. If the server refuses the password, connect again to be asked once more.

## Remember in Keychain

Tick **Remember in Keychain** to save a password or passphrase. It is saved only after the server has accepted it and the connection is made, so a wrong one is never saved. CleanerFiles can use a saved password while the screen is locked, so that a transfer can reconnect; after a restart only once you have logged in. If the Keychain cannot be used, you are simply asked again next time.

The box is not shown for a connection that is not saved, for a connection whose authentication is **Ask Each Time**, or after two wrong tries in a row. It is also not shown during **Test Connection**. A passphrase is also not saved if the same login then asks for a password or another passphrase.

You can also type a password or passphrase in the Connections window. See the topic Connections.

A saved secret is used without asking, except by **Test Connection**. If the server rejects it, the sheet appears. If the address or user of the connection has changed since it was saved, the sheet says so and you type the secret again.

## What a host key is

A server shows a host key to prove which computer it is. CleanerFiles checks it each time you connect, so that nobody else can pretend to be your server.

The first time you connect, the sheet shows the server's address, the type of the key and its fingerprint, a short form of the key. Compare the fingerprint with one from the server's administrator. **Copy Fingerprint** helps with that.

- **Trust and Connect** saves the key and connects. If the key changes later, you are warned.
- **Connect Once** connects without saving the key, so you are asked again next time.
- **Cancel** does not connect.

To see the keys that you trust, or to forget one, choose **Manage Known Hosts…** in **CleanerFiles › Settings…**.

The buttons of these sheets are dimmed for a moment when the sheet appears, so that a key you were already pressing does not answer it.

## When a host key has changed

The server may have been reinstalled, or somebody may be trying to intercept your connection. CleanerFiles does not connect. Ask the administrator for the new fingerprint before you go on.

- **Disconnect** changes nothing. **Return** and **Esc** choose it.
- **Copy Details** copies the server's name and both fingerprints, to send to the administrator.
- **Replace Trusted Key…** asks once more, and **Cancel** there goes back. Choose **Replace and Connect** only if the administrator has confirmed the new key. The old key is forgotten, and you cannot undo this.

If the old key is in a file that CleanerFiles does not write to, such as `~/.ssh/known_hosts`, there is no button to replace it. The sheet names the file and the line. Correct that file yourself.

## Certificate warnings

A connection that is protected with TLS, such as FTPS, has a certificate, with which the server proves which computer it is. This Mac checks it. If the check fails, nothing is sent to log you in, and a sheet gives the reason:

- The issuer is not trusted, or the server signed the certificate itself.
- The certificate is for another name than the address you connected to.
- The certificate has expired or is not valid yet.

The sheet shows the server's address and, for its certificate, the SHA-256 fingerprint, the name, the issuer and the dates. **Show Certificate** opens the details of every certificate that the server sent.

Choose **Cancel**, unless you know why the check fails and the server's administrator has confirmed the fingerprint. **Return** and **Esc** choose **Cancel** too.

**Continue** accepts this certificate for this connection only, not for other connections or other certificates. A saved connection remembers it on this Mac, and it is not exported. A connection that is not saved does not store it, so you may be asked again. If you change the protocol, host or port of a connection, the remembered certificate is forgotten.

Some problems cannot be accepted. CleanerFiles then shows no such sheet and does not connect: when the certificate has been revoked or has a fault that is not in the list above, when the connection cannot be protected properly, and for any problem with an Amazon address (one that ends in `.amazonaws.com`).

## When a certificate has changed

A warning sign and this title mean that the certificate is not the one you accepted before, and that this Mac does not trust it. The server may have a new certificate, or somebody may be trying to intercept your connection. Ask the administrator for the new fingerprint before you go on.

**Return** and **Esc** choose **Cancel**. **Continue…** asks once more, and **Cancel** there goes back. Choose **Continue** there only if the administrator has confirmed the new certificate.

## The banner above a pane

A connection that is made in the background shows no sheet. Instead, every pane on that connection has a banner that says the server needs your attention, and the **Transfers** button in the toolbar gets an orange dot. Choose **Review** to see the question. If you have not done so within two minutes, **Review** starts to connect again.

The banner also says when the connection was lost before you answered a question, shows messages that come from the connection, such as a request to touch your security key, and tells you if a trusted key could not be saved.
