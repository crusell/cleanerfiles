# Test servers

Real servers for the integration and fault tiers, in containers, and three native ones for macOS. The port plan is in `docs/testing.md` section 6, the
rules for the files here in section 7.

```sh
scripts/test-servers up       # builds, starts and seeds everything; writes .env.generated
scripts/test-servers status   # health and endpoints
scripts/test-servers reset    # seed tree and proxies as after "up", no toxics
scripts/test-servers down     # removes the containers and .env.generated

scripts/test-servers up --native   # macOS only: three servers without containers, see below
```

Needs `curl` and a running Docker (Engine 25 or later) with compose: Docker Desktop or Colima on a Mac. One stack per machine: the ports and the
project name `cfmtest` are fixed, so the script refuses to touch a stack that another checkout started.

**`up --native`** needs no Docker, only macOS on Apple silicon. It starts three programs as the current user, without
`sudo`, on 127.0.0.1 only; `status`, `reset` and `down` then act on them. It stops when a port is taken.

- `/usr/sbin/sshd` of macOS on port 2201, with its own configuration, `native/sshd_config`. It takes keys only: without
  root, sshd cannot check a password. Remote Login, `~/.ssh` and the ssh-agent play no part, and every session starts in
  the test directory instead of the home.
- SFTPGo on port 2022, with its REST API on 8087, and toxiproxy on 8474, whose only proxy is 2209 to SFTPGo. Both are
  downloaded once to `.generated/bin/` and checked against the SHA-256 in `native/versions.txt` on every `up`.

`native/versions.txt` is incomplete: nobody has agreed to the download yet, so the addresses and the hashes are missing,
and `up --native` stops with a message that says so.

**Nothing confines a session of the native sshd to the login directory.** It runs as the current user, so `/` is the disk of
this Mac and an absolute path reaches real files. A test that runs against the native servers works only below the login
directory: it asks the server for that directory and never uses `/` or `/home/test`, also not as the parent of
`.scratchDirectory`.

`CFM_TEST_USER` is the current account here, on both servers. The login directories are in `.generated/native/`, which
`down` removes; the keys and the downloads stay. There is no `full` directory.

**Legacy scp.** Two servers in containers have no SFTP, so that `scp -O` is the only file transfer: `sshd-nosftp` (port
2204) is the OpenSSH server without a `Subsystem` line, in an image that adds the GNU coreutils `ls`; `dropbear` (port 2208)
is Dropbear with the `ls` of BusyBox and no `sftp-server`. Both take the password and the keys of `authorized_keys`.
Dropbear allows five connections at a time from one address that have not logged in yet, and behind toxiproxy every test
has the same address. There is neither server in the native tier.

**SMB.** `samba` (port 4450, without toxiproxy) has the shares `cfmtest`, which is the login directory, and `cfm share`, an
empty one with a space in its name. Only macOS uses it: `Integration_Local_SMBMount` mounts them.
Its second user, `<CFM_TEST_USER>-refused`, is only for the test of a wrong password.

**Login directory** (`/home/test`, on SFTPGo `/srv/sftpgo/data`), made by `seed/seed.sh`:

- `seed`: the tree of `SeedTree.swift`; `scratch`: empty, for the tests to write in
- `denied`: `file` and `directory`, which the test user can neither read nor list
- `full`: a file system of 16 MB, on `sshd-main` only
- `.ssh`: `authorized_keys`, on `dropbear` only, made by its entrypoint, because Dropbear reads the keys nowhere else

`reset` makes the first three anew and empties `full`. It does not touch anything else that a test left in the login
directory, nor `tc` rules in a container; `down` and `up` do.

**The test user** (`CFM_TEST_USER`) is `cfmtest` on every server in a container, whatever the name of the login directory.

**`.generated/`** is made once and reused, until `make-pki.sh` changes; delete it to get new keys.

- `keys/` (`CFM_TEST_KEY_DIR`): `id_ed25519`, `id_ecdsa`, `id_rsa`; the same with a passphrase as `*_enc`, and
  `passphrase`; `id_cert` with `id_cert-cert.pub`, which only `sshd-main` and the native sshd accept; `authorized_keys`; `totp_secret`
- `pki/` (`CFM_TEST_PKI_DIR`): `ssh_user_ca`, `ssh_host_ca`, `hostkeys/`; the TLS test authority `ca.pem` and `ca.key`

**SFTPGo** has the users `CFM_TEST_USER` and `<CFM_TEST_USER>-totp`; the second one logs in only
with keyboard-interactive: the password, then a one-time code from `CFM_TEST_TOTP_SECRET`. Its REST API is at `CFM_TEST_SFTPGO_ADMIN`, user `admin`, password
`CFM_TEST_PASSWORD`.

Nothing secret is in the repository: the password is new for each `up`, and `.generated/` and `.env.generated` are ignored
by git.

Licences: toxiproxy MIT; SFTPGo AGPL-3.0, the unmodified upstream image or program; our own images are Alpine with its packages of
OpenSSH, Dropbear (MIT), Samba (GPL-3.0), OpenSSL, google-authenticator, iproute2, Perl and, in `sshd-nosftp` only, GNU coreutils
(GPL-3.0). All of it is for tests only and never shipped with the app.
