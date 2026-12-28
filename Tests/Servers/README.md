# Test servers

Real servers for the integration and fault tiers, in containers. The port plan is in `docs/testing.md` section 6, the
rules for the files here in section 7.

```sh
scripts/test-servers up       # builds, starts and seeds everything; writes .env.generated
scripts/test-servers status   # health and endpoints
scripts/test-servers reset    # seed tree and proxies as after "up", no toxics
scripts/test-servers down     # removes the containers and .env.generated
```

Needs `curl` and a running Docker (Engine 25 or later) with compose: Docker Desktop or Colima on a Mac. One stack per machine: the ports and the
project name `cfmtest` are fixed, so the script refuses to touch a stack that another checkout started.

**Login directory** (`/home/test`, on SFTPGo `/srv/sftpgo/data`), made by `seed/seed.sh`:

- `seed`: the tree of `SeedTree.swift`; `scratch`: empty, for the tests to write in
- `denied`: `file` and `directory`, which the test user can neither read nor list
- `full`: a file system of 16 MB, on `sshd-main` only

`reset` makes the first three anew and empties `full`. It does not touch anything else that a test left in the login
directory, nor `tc` rules in a container; `down` and `up` do.

**The test user** (`CFM_TEST_USER`) is `cfmtest` on every server, whatever the name of the login directory.

**`.generated/`** is made once and reused, until `make-pki.sh` changes; delete it to get new keys.

- `keys/` (`CFM_TEST_KEY_DIR`): `id_ed25519`, `id_ecdsa`, `id_rsa`; the same with a passphrase as `*_enc`, and
  `passphrase`; `id_cert` with `id_cert-cert.pub`, which only `sshd-main` accepts; `authorized_keys`; `totp_secret`
- `pki/` (`CFM_TEST_PKI_DIR`): `ssh_user_ca`, `ssh_host_ca`, `hostkeys/`; the TLS test authority `ca.pem` and `ca.key`

**SFTPGo** has the users `CFM_TEST_USER` and `<CFM_TEST_USER>-totp`; the second one logs in only
with keyboard-interactive: the password, then a one-time code from `CFM_TEST_TOTP_SECRET`. Its REST API is at `CFM_TEST_SFTPGO_ADMIN`, user `admin`, password
`CFM_TEST_PASSWORD`.

Nothing secret is in the repository: the password is new for each `up`, and `.generated/` and `.env.generated` are ignored
by git.

Licences: toxiproxy MIT; SFTPGo AGPL-3.0, the unmodified upstream image; our own images are Alpine with its packages of
OpenSSH, OpenSSL, google-authenticator, iproute2 and Perl. All of it is for tests only and never shipped with the app.
