# Test servers

Real servers for the integration and fault tiers, in containers, and three native ones for macOS. The port plan is in `docs/testing.md` section 6, the
rules for the files here in section 7.

```sh
scripts/test-servers up       # builds, starts and seeds everything; writes .env.generated
scripts/test-servers status   # health, endpoints and one request to each S3 and WebDAV endpoint
scripts/test-servers up --profile nightly   # the same with two ProFTPD servers, Garage and Nextcloud
scripts/test-servers reset    # seed tree and proxies as after "up", no toxics
scripts/test-servers record   # stores what the running FTP, WebDAV and S3 servers answer as test data, see below
scripts/test-servers down     # removes the containers and .env.generated
scripts/test-servers hosts    # checks that the virtual-hosted S3 names resolve; needs no Docker and changes nothing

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
- SFTPGo with SFTP on port 2022, WebDAV on 10080 and its REST API on 8087, and toxiproxy on 8474, whose proxies are
  2209 (SFTP) and 8086 (WebDAV) to SFTPGo. Both are
  downloaded once to `.generated/bin/` and checked against the SHA-256 in `native/versions.txt` on every `up`.

SFTPGo is 2.7.6 here and 2.8.0 in the container, because 2.8.0 has no file for macOS. `docs/testing.md` section 6 says
what the native servers do differently.

**Nothing confines a session of the native sshd to the login directory.** It runs as the current user, so `/` is the disk of
this Mac and an absolute path reaches real files. A test that runs against the native servers works only below the login
directory: it asks the server for that directory and never uses `/` or `/home/test`, also not as the parent of
`.scratchDirectory`.

`CFM_TEST_USER` is the current account here, on both servers. The login directories are in `.generated/native/`, which
`down` removes; the keys and the downloads stay. There is no `full` directory.

**S3.** Both servers have the buckets `cfmtest` and `cfmtest-second` and take the same key pair, which `up` makes anew:
`CFM_TEST_S3_ACCESS_KEY` (`GK` and 24 hexadecimal digits, the form that Garage takes) and `CFM_TEST_S3_SECRET_KEY`.

| Server | Port | Env key | Profile | Region |
|---|---|---|---|---|
| SeaweedFS | 9001 | `CFM_TEST_S3_MAIN` | core | `us-east-1`; it accepts any |
| Garage | 9002 | `CFM_TEST_S3_SECOND` | nightly | `garage` |

ListBuckets of Garage gives the buckets in any order, which changes between requests.

Path-style requests go to `http://127.0.0.1:<port>/<bucket>/<key>`, virtual-hosted ones to
`http://<bucket>.s3.localhost:<port>/<key>`. The second form needs the names to resolve to 127.0.0.1. macOS does that by
itself; `hosts` checks `s3.localhost` and `cfmtest.s3.localhost` and, if they do not, prints the two `/etc/hosts` lines. It
never writes that file.

**WebDAV and HTTPS.** Every server is reached through toxiproxy, and takes the user `CFM_TEST_USER` with
`CFM_TEST_PASSWORD`.

| Port | Env key | Server | Authentication | Certificate |
|---|---|---|---|---|
| 8081 | `CFM_TEST_DAV_APACHE` | Apache httpd `mod_dav` | Basic; none below `/public/` | plain HTTP |
| 8082 | `CFM_TEST_DAV_APACHE_DIGEST` | the same | Digest | plain HTTP |
| 8083 | `CFM_TEST_DAV_NGINX` | nginx with dav-ext | Basic | plain HTTP |
| 8084 | `CFM_TEST_DAV_HACDIAS` | hacdias/webdav | Basic | plain HTTP |
| 8085 | `CFM_TEST_DAV_NEXTCLOUD` | Nextcloud, nightly | Basic | plain HTTP |
| 8086 | `CFM_TEST_DAV_SFTPGO` | SFTPGo | Basic | plain HTTP |
| 8443 | `CFM_TEST_DAV_APACHE_TLS` | Apache httpd | Basic | `localhost`, of the test authority; TLS 1.2 and 1.3 |
| 8444 | `CFM_TEST_TLS_SELFSIGNED` | the same | Basic | self-signed |
| 8445 | `CFM_TEST_TLS_WRONGHOST` | the same | Basic | for `wrong.example.test` |
| 8446 | `CFM_TEST_TLS_EXPIRED` | the same | Basic | expired in 2020 |
| 8447 | `CFM_TEST_TLS_12ONLY` | the same | Basic | `localhost`; TLS 1.2 only |
| 8448 | `CFM_TEST_TLS_13ONLY` | the same | Basic | `localhost`; TLS 1.3 only |

`/public/` exists on 8081 only and allows `GET`, `HEAD`, `OPTIONS` and `PROPFIND` without a login. It is served from
`/srv/public` in the container, outside the login directory, so that the root listing is that of the other servers, and
holds one file, `hello.txt`, whose time is that of the container's start. Nextcloud serves the login directory at `/remote.php/dav/files/cfmtest/`; it installs itself
at every `up`, which took about 20 s on an Apple silicon Mac; its health check allows 5 minutes. It does not list
the seed names with a backslash and in the NFD form. HTTPS tests on Linux need the test authority installed
(`docs/testing.md` section 6).

The proxies of these servers are `seaweedfs`, `garage`, `httpd`, `httpd-digest`, `httpd-tls`, `httpd-selfsigned`,
`httpd-wronghost`, `httpd-expired`, `httpd-tls12`, `httpd-tls13`, `nginx-dav`, `hacdias`, `sftpgo-dav` and `nextcloud`.

**Memory limits**: `seaweedfs` and `httpd` 1,500 MB, `hacdias` and `nextcloud` 1,400 MB, `nginx-dav` and `garage` 512 MB.
With 512 MB, `httpd` was killed while it stored a file of 1 GiB.

**Health checks** of the servers without `nc`: `httpd` and `nginx-dav` run `config/httpd/listening.pl` with their ports,
`garage`, whose image holds its program alone, asks for the bucket `cfmtest`, and `nextcloud` reads `status.php` with PHP.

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
| `tls13` | 2122, no proxy | 21110-21113, no proxies | explicit TLS 1.3 only; the same rule |
| `noreuse` | 2123 | 21120-21123 | accepts a data connection with a full handshake |
| `implicit` | 2990, no proxy | 21130-21133, no proxies | TLS from the first byte |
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
vsftpd and ProFTPD leave names that start with a dot out of `LIST`. `tls13` and `implicit` have no proxies, because
toxiproxy can cut the end off an upload with TLS 1.3 (`docs/testing.md` section 8.1).

**`record`** asks the servers that run, so Garage, Nextcloud and ProFTPD need the nightly profile. It writes into
`Sources/TestSupport/Fixtures/`, whose `README.md` describes the files:

- `webdav/<server>-<version>/` for httpd, nginx, hacdias, SFTPGo and Nextcloud: each directory is replaced as a whole. It
  lists `recording/seed` and `recording/seed-odd` in the login directory, which `seed/recording.sh` makes and `record`
  removes afterwards.
- `s3/<server>-<version>/` for SeaweedFS and Garage: 14 documents, replaced one by one. Other files there are never
  removed or changed. The objects and uploads that it makes in `cfmtest` are removed afterwards.

Nothing of a server is stored if a status is not the expected one or a credential or an address is found in the files. The
times, upload ids and key prefixes differ from run to run.

For FTP it writes `listings/<server>-<version>.txt` with `record-ftp.pl` for vsftpd, SFTPGo and,
if it runs, ProFTPD. Every run changes the date in the file and, for ProFTPD, the `unique` facts and the time of `..`; do not
commit a file where nothing else has changed. The packages of vsftpd and ProFTPD are those of the pinned Alpine release, so a
rebuilt image can bring a new version and `record` a new file: then remove the old one and change `corpus` in
`Tests/FTPBackendTests/ListParserTests.swift`.

**Login directory** (`/home/test`; on SFTPGo `/srv/sftpgo/data`; on Nextcloud the files of the user,
`/var/www/html/data/cfmtest/files`), made by `seed/seed.sh`:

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
  certificates and keys `localhost`, `wronghost`, `expired` and `selfsigned` of the FTP and HTTPS servers. `localhost` is valid for 825
  days, the most that macOS accepts

**SFTPGo** has the users `CFM_TEST_USER` and `<CFM_TEST_USER>-totp`; the second one logs in only
with keyboard-interactive: the password, then a one-time code from `CFM_TEST_TOTP_SECRET`. Its REST API is at `CFM_TEST_SFTPGO_ADMIN`, user `admin`, password
`CFM_TEST_PASSWORD`.

Nothing secret is in the repository: the password and the S3 keys are new for each `up`, and `.generated/` and
`.env.generated` are ignored by git.

Licences: toxiproxy MIT; SFTPGo AGPL-3.0, the unmodified upstream image or program; SeaweedFS Apache-2.0, Garage
AGPL-3.0 and Nextcloud AGPL-3.0, unmodified upstream images. Our `httpd` image is the official one (Apache-2.0, on
Debian); that of `nginx-dav` is `dgraziotin/nginx-webdav-nononsense` (MIT as the image states, nginx BSD-2-Clause); that of
`hacdias` is Alpine with Perl and the program of `hacdias/webdav` (MIT). Our other images are Alpine with its packages of
OpenSSH, Dropbear (MIT), vsftpd (GPL-2.0), ProFTPD (GPL-2.0), Samba (GPL-3.0), OpenSSL, google-authenticator, iproute2,
Perl and, in `sshd-nosftp` only, GNU coreutils (GPL-3.0). All of it is for tests only and never shipped with the app.
