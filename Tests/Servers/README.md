# Test servers

Real servers for the integration and fault tiers, in containers, and three native ones for macOS. The port plan is in `docs/testing.md` section 6, the
rules for the files here in section 7.

```sh
scripts/test-servers up       # builds, starts and seeds everything; writes .env.generated
scripts/test-servers status   # health and endpoints
scripts/test-servers up --profile nightly   # the same with the two ProFTPD servers
scripts/test-servers reset    # seed tree and proxies as after "up", no toxics
scripts/test-servers record   # stores the listings of the running FTP servers as test data, see below
scripts/test-servers down     # removes the containers and .env.generated

scripts/test-servers up --native   # macOS only: three servers without containers, see below
```

Needs `curl` and a running Docker (Engine 25 or later) with compose: Docker Desktop or Colima on a Mac. One stack per machine: the ports and the
project name `cfmtest` are fixed, so the script refuses to touch a stack that another checkout started, and only one `up`, `reset`, `record` or `down` runs at
a time (`/tmp/cfmtest.lock`).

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
macOS can keep a sign-in and use it in place of a wrong password; the test of that is then cancelled with a message.

**FTP.** vsftpd runs once per configuration, `images/vsftpd/conf/<name>.conf` after `common.inc`, as `vsftpd-<name>`:

| Name | Control port | Passive ports | What it is for |
|---|---|---|---|
| `tls12` | 2121 | 21100-21103 | plain FTP and explicit TLS 1.2; data connections must resume the TLS session |
| `tls13` | 2122 | 21110-21113 | explicit TLS 1.3 only; the same rule |
| `noreuse` | 2123 | 21120-21123 | accepts a data connection with a full handshake |
| `implicit` | 2990 | 21130-21133 | TLS from the first byte |
| `legacy` | 2124 | 21140-21143 | plain FTP; `legacy` in the login directory has names that are not UTF-8 |
| `badpasv` | 2125, no proxy | 21150-21153, no proxies | answers `PASV` with 10.0.0.1, where nothing is |
| `active` | 2126 | none | active mode, on Linux hosts only; the tests are at `CFM_TEST_FTP_ACTIVE_ADDRESS` |
| `selfsigned` | 2127 | 21160-21163 | a certificate that no authority signed |
| `wronghost` | 2128 | 21170-21173 | a certificate for `wrong.example.test` |
| `expired` | 2129 | 21180-21183 | a certificate that expired in 2020 |

SFTPGo also speaks FTP, plain and with explicit TLS, on 2130 with passive ports 21190-21193. With the nightly profile,
ProFTPD runs as `proftpd` (2131, 21200-21203) and, with implicit TLS, as `proftpd-implicit` (2991, 21210-21213).

A server writes its passive port into its reply, so the server, its proxy and the published port have the same number, and
the proxy is named `<proxy of the control port>-<port>`. A toxic on one of them leaves the control connection alone.
vsftpd and ProFTPD leave names that start with a dot out of `LIST`.

**`record`** writes `Sources/TestSupport/Fixtures/listings/<server>-<version>.txt` with `record-ftp.pl` for vsftpd, SFTPGo and,
if it runs, ProFTPD. Every run changes the date in the file and, for ProFTPD, the `unique` facts and the time of `..`; do not
commit a file where nothing else has changed. The packages of vsftpd and ProFTPD are those of the pinned Alpine release, so a
rebuilt image can bring a new version and `record` a new file: then remove the old one and change `corpus` in
`Tests/FTPBackendTests/ListParserTests.swift`.

**Login directory** (`/home/test`, on SFTPGo `/srv/sftpgo/data`), made by `seed/seed.sh`:

- `seed`: the tree of `SeedTree.swift`; `scratch`: empty, for the tests to write in
- `denied`: `file` and `directory`, which the test user can neither read nor list
- `full`: a file system of 16 MB, on `sshd-main` only
- `legacy`: names in Latin-1, Windows-1251 and Shift JIS, on `vsftpd-legacy` only, made by `seed/legacy.sh`
- `.ssh`: `authorized_keys`, on `dropbear` only, made by its entrypoint, because Dropbear reads the keys nowhere else

`reset` makes the first three anew and empties `full`. It does not touch anything else that a test left in the login
directory, nor `tc` rules in a container; `down` and `up` do.

**The test user** (`CFM_TEST_USER`) is `cfmtest` on every server in a container, whatever the name of the login directory.

**`.generated/`** is made once and reused, until `make-pki.sh` changes; delete it to get new keys.

- `keys/` (`CFM_TEST_KEY_DIR`): `id_ed25519`, `id_ecdsa`, `id_rsa`; the same with a passphrase as `*_enc`, and
  `passphrase`; `id_cert` with `id_cert-cert.pub`, which only `sshd-main` and the native sshd accept; `authorized_keys`; `totp_secret`
- `pki/` (`CFM_TEST_PKI_DIR`): `ssh_user_ca`, `ssh_host_ca`, `hostkeys/`; the TLS test authority `ca.pem` and `ca.key`; `tls/`: the
  certificates and keys `localhost`, `wronghost`, `expired` and `selfsigned` of the FTP servers. `localhost` is valid for 825
  days, the most that macOS accepts

**SFTPGo** has the users `CFM_TEST_USER` and `<CFM_TEST_USER>-totp`; the second one logs in only
with keyboard-interactive: the password, then a one-time code from `CFM_TEST_TOTP_SECRET`. Its REST API is at `CFM_TEST_SFTPGO_ADMIN`, user `admin`, password
`CFM_TEST_PASSWORD`.

Nothing secret is in the repository: the password is new for each `up`, and `.generated/` and `.env.generated` are ignored
by git.

Licences: toxiproxy MIT; SFTPGo AGPL-3.0, the unmodified upstream image or program; our own images are Alpine with its packages of
OpenSSH, Dropbear (MIT), vsftpd (GPL-2.0), ProFTPD (GPL-2.0), Samba (GPL-3.0), OpenSSL, google-authenticator, iproute2, Perl and, in `sshd-nosftp` only, GNU coreutils
(GPL-3.0). All of it is for tests only and never shipped with the app.
